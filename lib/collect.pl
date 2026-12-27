#!/usr/bin/perl
# Reads the agents' own login files and session logs (never writes to them),
# asks each provider for its limits, and renders panel.html / title.txt /
# data.json into the state directory. Core Perl modules only.
use strict; use warnings;
use JSON::PP; use File::Find; use POSIX qw(mktime strftime);
use Time::Local qw(timegm); use Compress::Zlib ();
use Digest::SHA qw(sha256_hex);

my ($CONF, $STATE, $LIB, $KEEP_LIMITS) = @ARGV;
die "usage: collect.pl CONFIG STATE_DIR LIB_DIR\n" unless $LIB;
umask 077;
my $NOW  = time;
my $KEEP = $NOW - 31 * 86400;
# Never hang: a run that takes this long is stopped, and the next one starts fresh.
my $MAX_RUN = 900;
$SIG{ALRM} = sub { print STDERR "stopped after $MAX_RUN seconds\n"; POSIX::_exit(124) }; alarm $MAX_RUN;
my $MAX_LINE = 50_000_000;    # longer lines are skipped, not loaded
my $FLOOR = 180;    # seconds between two requests to the same provider
my $J    = JSON::PP->new->ascii->canonical->allow_nonref;

# ---------- config: parsed as data, never executed ----------
my %C;
if (open my $fh, '<', $CONF) {
    while (<$fh>) {
        next unless /^\s*([A-Z_]+)\s*=\s*(.*?)\s*$/;
        my ($k, $v) = ($1, $2);
        $v =~ s/^(["'])(.*)\1$/$2/;
        $v =~ s/^~(?=\/|$)/$ENV{HOME}/;
        $C{$k} = $v if length $v;
    }
}
my $HOME_DIR = $C{AGENTS_HOME} || $ENV{HOME};
my $CLAUDE   = $C{CLAUDE_DIR}        || "$HOME_DIR/.claude";
my $CODEX    = $C{CODEX_DIR}         || "$HOME_DIR/.codex";
my $OCDATA   = $C{OPENCODE_DATA_DIR} || "$HOME_DIR/.local/share/opencode";
my $VER      = do { my $v = ''; if (open my $fh, '<', "$LIB/../VERSION") { $v = <$fh> // ''; $v =~ s/\s+//g } $v || 'dev' };
my $UA       = $C{USER_AGENT}        || "agwatch-macos/$VER";
my %URL = (
    anthropic     => 'https://api.anthropic.com/api/oauth/usage',
    openai        => 'https://chatgpt.com/backend-api/wham/usage',
    zai           => 'https://api.z.ai/api/monitor/usage/quota/limit',
    zhipu         => 'https://open.bigmodel.cn/api/monitor/usage/quota/limit',
    'opencode-go' => 'https://opencode.ai/inference/go/v1/usage',
);
# Fixed paths: a different program earlier in PATH must never receive a login.
my %TOOL = (curl => '/usr/bin/curl', sqlite3 => '/usr/bin/sqlite3', security => '/usr/bin/security');
# Requests go straight to the provider with the system's certificates, whatever
# the calling shell has set. The menu bar item never sees such variables anyway.
delete $ENV{$_} for grep { /_proxy$/i || /^(?:CURL_|SSL)/ } keys %ENV;

# ---------- caches: plain text, checked when read, never executed ----------
# usage.tsv, rebuilt from the logs whenever anything in it looks wrong:
#   F path offset inode model cwd session      one session file
#   E key + 12 event fields                    one API call
#   O signature last                           state of the OpenCode database
# limits.json: last limits, when each provider was asked, prices of used models
my $S;    # what load_state() returns
my $DIRTY = 0;    # usage.tsv no longer has everything
my $READ = 0;     # bytes of logs read in this run
my $FORMAT = 'agwatch-macos usage 3';
my $MAX_CACHE = 200_000_000;
sub pack_field { my $v = shift; return '\\N' unless defined $v; $v =~ s/([\\\t\n\r])/sprintf '\\x%02x', ord $1/ge; utf8::encode($v); $v }
sub unpack_field { my $v = shift; return undef if $v eq '\\N'; utf8::decode($v); $v =~ s/\\x([0-9a-f]{2})/chr hex $1/ge; $v }
sub load_usage {    # undef when it cannot be used as it is
    my $file = "$STATE/usage.tsv";
    return if !-f $file || -s _ > $MAX_CACHE;
    open my $fh, '<:raw', $file or return;
    my $head = <$fh> // ''; chomp $head;
    return if $head ne $FORMAT;
    my %u = (files => {}, ev => {});
    my $ints = sub { !grep { !defined || !/^\d{1,20}$/ } @_ };
    while (my $l = <$fh>) {
        chomp $l;
        my ($t, $k, @f) = map { unpack_field($_) } split /\t/, $l, -1;
        if ($t eq 'E') {
            return unless @f == 12 && $ints->(@f[0, 6 .. 10]) && (!defined $f[11] || defined num($f[11]));
            $f[$_] += 0 for 0, 6 .. 10, defined $f[11] ? 11 : ();
            $u{ev}{$k} = \@f;
        } elsif ($t eq 'F') {
            return unless @f == 5 && $ints->(@f[0, 1]);
            my %h; @h{qw(off ino model cwd sid)} = @f;
            $h{$_} += 0 for qw(off ino);
            delete $h{$_} for grep { !defined $h{$_} } keys %h;
            $u{files}{$k} = \%h;
        } elsif ($t eq 'O') {
            return unless @f == 1 && $ints->($f[0]);
            @u{qw(oc_sig oc_last)} = ($k, $f[0] + 0);
        } elsif ($t eq 'END') { return \%u }
        else { return }
    }
    return;    # cut off halfway
}
sub load_state {
    my $u = load_usage();
    $DIRTY = $u ? 0 : 2;    # 2: must be written now
    my $s = $u || { files => {}, ev => {} };
    my $d = -f "$STATE/limits.json" && -s _ < 5_000_000 ? slurp_json("$STATE/limits.json") : undef;
    $d ||= {};
    for my $id (grep { /^[a-z-]{1,20}$/ } keys %{ hash($d->{prov}) }) {
        my $c = hash($d->{prov}{$id}); my %p;
        for (qw(at tried retry)) { my $n = num($c->{$_}); $p{$_} = int $n if defined $n && $n > 0 && $n <= $NOW + 3600 }
        $p{status} = $c->{status} if defined $c->{status} && !ref $c->{status} && $c->{status} =~ /^[a-z_]{1,20}$/;
        $p{mark} = $c->{mark} if defined $c->{mark} && !ref $c->{mark} && $c->{mark} =~ /^[0-9a-f]{8}$/;
        my $code = num($c->{code}); $p{code} = int $code if $code;
        $p{limits} = [ grep { ref eq 'HASH' && defined $_->{label} && !ref $_->{label} } @{ $c->{limits} } ] if ref $c->{limits} eq 'ARRAY';
        $s->{prov}{$id} = \%p;
    }
    $s->{prov} ||= {};
    my $rl = hash($d->{codex_rl}); my $at = num($d->{codex_rl_at});
    @$s{qw(codex_rl codex_rl_at)} = ($rl, $at) if %$rl && $at && $at <= $NOW + 3600;
    my $kr = num($d->{keychain_retry}); $s->{keychain_retry} = $kr if $kr && $kr <= $NOW + 3600;
    my $pr = hash($d->{prices});
    @$s{qw(prices prices_at)} = ($pr, $d->{prices_at}) if defined $d->{prices_at} && !grep { defined && ref ne 'HASH' } values %$pr;
    return $s;
}
sub save_usage {
    return unless $DIRTY;
    # Rewriting it every few minutes for a handful of new lines wears the disk for
    # nothing. What is not saved is read again from the same place next time.
    my @st = stat "$STATE/usage.tsv";
    return if @st && $DIRTY < 2 && $READ < 20_000_000 && $NOW - $st[9] < 1800;
    my @out = ($FORMAT);
    for my $k (keys %{ $S->{files} }) { push @out, join "\t", 'F', map { pack_field($_) } $k, @{ $S->{files}{$k} }{qw(off ino model cwd sid)} }
    for my $k (keys %{ $S->{ev} }) { push @out, join "\t", 'E', map { pack_field($_) } $k, @{ $S->{ev}{$k} }[0 .. 11] }
    push @out, join "\t", 'O', pack_field($S->{oc_sig}), $S->{oc_last} // 0 if defined $S->{oc_sig};
    spew("$STATE/usage.tsv", join "\n", @out, 'END', '');
    $DIRTY = 0;
}
sub save_limits { spew("$STATE/limits.json", $J->encode({ map { $_ => $S->{$_} } grep { defined $S->{$_} } qw(prov codex_rl codex_rl_at keychain_retry prices prices_at) })) }

# ---------- helpers ----------
sub slurp_json {
    my ($p) = @_;
    open my $fh, '<:raw', $p or return;
    local $/; my $t = <$fh>;
    my $d = eval { decode_json($t) };
    return ref $d eq 'HASH' ? $d : undef;
}
sub hash { ref $_[0] eq 'HASH' ? $_[0] : {} }    # files and replies can hold anything anywhere
sub spew {
    my ($p, $t) = @_;
    open my $fh, '>:raw', "$p.tmp" or die "write $p: $!\n";
    print {$fh} $t; close $fh or die "write $p: $!\n";
    rename "$p.tmp", $p or die "rename $p: $!\n";
}
sub epoch {    # ISO-8601, seconds or milliseconds -> epoch seconds
    my ($t) = @_;
    return undef unless defined $t && !ref $t;    # undef, not an empty list: callers build hashes with this
    return $t > 1e11 ? int($t / 1000) : int($t) if $t =~ /^\d+(?:\.\d+)?$/ && $t > 0;
    return undef unless $t =~ /^(\d{4})-(\d\d)-(\d\d)[T ](\d\d):(\d\d):(\d\d)(?:\.\d+)?(Z|[+-]\d\d:?\d\d)?$/;
    my $e = eval { timegm($6, $5, $4, $3, $2 - 1, $1) } // return undef;
    my $z = $7 // 'Z';
    if ($z =~ /^([+-])(\d\d):?(\d\d)$/) { $e -= ($1 eq '-' ? -1 : 1) * ($2 * 3600 + $3 * 60) }
    return $e;
}
sub num {    # a finite number of sane size, or undef
    my ($v) = @_;
    return undef unless defined $v && !ref $v && $v =~ /^-?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?$/;
    return abs($v) < 1e18 ? $v + 0 : undef;
}
sub count { my $n = num($_[0]) // 0; $n < 0 ? 0 : $n > 1e12 ? 1e12 : int $n }    # tokens
sub base { my ($p) = @_; $p =~ s{\\+}{/}g; $p =~ s{/+$}{}; $p =~ s{.*/}{}; length $p ? $p : 'unknown' }
sub unq { my ($s) = @_; utf8::decode($s); my $r = eval { $J->decode(qq("$s")) }; defined $r ? $r : $s }
sub title { join ' ', map { ucfirst } split /[\s_:\/-]+/, $_[0] }
sub win {
    my ($label, $pct, $reset) = @_;
    $pct = num($pct); return () unless defined $pct;
    $label =~ s/[[:cntrl:]]+/ /g; $label = substr $label, 0, 60;
    $pct = 0 if $pct < 0; $pct = 100 if $pct > 100;
    $reset = epoch($reset);
    $reset = undef if $reset && $reset > $NOW + 400 * 86400;    # nonsense, and too big for a calendar
    ($pct, $reset) = (0, undef) if $reset && $reset <= $NOW;    # window already rolled over
    return { label => $label, usedPercent => $pct, resetAt => $reset ? $reset * 1000 : undef };
}
sub span_label {
    my $sec = num($_[0]);
    return 'Usage limit' unless $sec && $sec > 0 && $sec < 1e9;
    return '5 hour usage limit' if abs($sec - 18000) < 600;
    return 'Weekly usage limit' if abs($sec - 604800) < 7200;
    return 'Monthly usage limit' if $sec > 27 * 86400 && $sec < 32 * 86400;
    return $sec % 86400 ? sprintf('%g hour limit', $sec / 3600) : sprintf('%d day limit', $sec / 86400);
}

# ---------- 1. local usage from session logs ----------
# Event: [time, agent, session, project, provider, model, in, out, cached, written, written1h, cost]
# Reads lines like <$fh>, but never holds more than one line of $MAX_LINE bytes.
sub careful_reader {
    my ($fh, $skipped) = @_;
    my ($buf, $pos, $drop) = ('', 0, 0);
    return sub {
        while (1) {
            my $i = index $buf, "\n", $pos;
            if ($i >= 0) {
                my $l = substr $buf, $pos, $i + 1 - $pos; $pos = $i + 1;
                return $l unless $drop;
                $skipped->($drop + length $l); $drop = 0; next;
            }
            substr($buf, 0, $pos) = ''; $pos = 0;
            if ($drop || length $buf > $MAX_LINE) { $drop += length $buf; $buf = '' }
            my $n = read $fh, $buf, 1 << 20, length $buf;
            if (!$n) { return !$drop && length $buf ? do { my $l = $buf; $buf = ''; $l } : undef }
        }
    };
}
sub tail_file {
    my ($path, $agent, $parse) = @_;
    my @st = stat $path or return;
    return if $st[9] < $KEEP;
    my $f = $S->{files}{$path};
    # Same file, only longer: continue from the last offset. Otherwise start over.
    $f = $S->{files}{$path} = { off => 0, ino => $st[1] }
        if !$f || $f->{ino} != $st[1] || $f->{off} > $st[7];
    $f->{seen} = $NOW;
    return if $f->{off} == $st[7];
    open my $fh, '<:raw', $path or return;
    $DIRTY ||= 1; $READ += $st[7] - $f->{off};
    seek $fh, $f->{off}, 0;
    # Only a file larger than the limit can hold a line that is.
    my $next = $st[7] - $f->{off} > $MAX_LINE ? careful_reader($fh, sub { $f->{off} += $_[0] }) : sub { scalar <$fh> };
    while (defined(my $l = $next->())) {
        last unless substr($l, -1) eq "\n";    # half-written last line: next time
        $f->{off} += length $l;
        eval { $parse->($l, $f, $path) };    # one strange line must not stop the rest
    }
}
sub parse_claude {
    my ($l, $f, $path) = @_;
    # Quotes inside JSON strings are escaped, so these only match real keys.
    # Regexes instead of a JSON decode: session logs run to gigabytes.
    return if index($l, '"type":"assistant"') < 0;
    my $u = rindex $l, '"usage":{'; return if $u < 0;
    my $use = substr $l, $u, 1500;
    my ($model) = $l =~ /"model":"([^"]+)"/ or return;
    return if $model =~ /^</;
    my $ts; $ts = $1 while $l =~ /"timestamp":"([^"]+)"/g;
    my $t = epoch($ts) or return;
    return if $t < $KEEP;
    my %n;
    for my $k (qw(input_tokens output_tokens cache_read_input_tokens cache_creation_input_tokens ephemeral_1h_input_tokens)) {
        $n{$k} = $use =~ /"$k":(\d+)/ ? count($1) : 0;
    }
    my ($id) = $l =~ /"id":"(msg_[^"]+)"/;
    my $cwd; $cwd = $1 while $l =~ /"cwd":"((?:[^"\\]|\\.)*)"/g;
    my $sid; $sid = $1 while $l =~ /"sessionId":"([^"]+)"/g;
    $sid ||= base($path);
    # One API call is logged once per content block with the same message id.
    my $key = 'c:' . ($id || "$path:$f->{off}");
    my $old = $S->{ev}{$key};
    return if $old && $old->[7] > $n{output_tokens};
    ($t, $sid) = ($old->[0], $old->[2]) if $old;
    $S->{ev}{$key} = [ $t, 'claude', $sid, defined $cwd ? base(unq($cwd)) : '', 'anthropic', $model,
        @n{qw(input_tokens output_tokens cache_read_input_tokens cache_creation_input_tokens ephemeral_1h_input_tokens)}, undef ];
}
sub parse_codex {
    my ($l, $f, $path) = @_;
    my $head = substr $l, 0, 200;
    if ($head =~ /"type":"(?:turn_context|session_meta)"/) {
        $f->{model} = $1 if $head =~ /turn_context/ && $l =~ /"model":"([^"]+)"/;
        $f->{cwd}   = base(unq($1)) if $l =~ /"cwd":"((?:[^"\\]|\\.)*)"/;
        $f->{sid} ||= $1 if $head =~ /session_meta/ && $l =~ /"id":"([^"]+)"/;
        return;
    }
    return if index($l, '"type":"token_count"') < 0;
    my ($ts) = $l =~ /"timestamp":"([^"]+)"/; my $t = epoch($ts) or return;
    if ($l =~ /"rate_limits":\{/ && $t > ($S->{codex_rl_at} // 0)) {
        my $r = hash(hash(hash(eval { decode_json($l) })->{payload})->{rate_limits}); my %keep;
        for my $w (qw(primary secondary)) {
            my %v = map { $_ => num(hash($r->{$w})->{$_}) } qw(used_percent window_minutes resets_at);
            $keep{$w} = \%v if defined $v{used_percent};
        }
        if (%keep && $t <= $NOW + 3600 && ($r->{limit_id} // 'codex') eq 'codex') { @$S{qw(codex_rl codex_rl_at)} = (\%keep, $t) }
    }
    return if $t < $KEEP;
    my ($last)  = $l =~ /"last_token_usage":\{([^}]*)\}/ or return;
    my ($total) = $l =~ /"total_token_usage":\{([^}]*)\}/;
    my %n = map { $_ => ($last =~ /"$_":(\d+)/ ? count($1) : 0) }
        qw(input_tokens cached_input_tokens cache_write_input_tokens output_tokens);
    return unless $n{input_tokens} || $n{output_tokens};
    my $tt = ($total // '') =~ /"total_tokens":(\d+)/ ? $1 : "o$f->{off}";
    my $sid = $f->{sid} || base($path);
    # Repeated token_count lines carry an unchanged running total: same call.
    my $key = "x:$sid:$tt";
    return if $S->{ev}{$key};
    my $in = $n{input_tokens} - $n{cached_input_tokens} - $n{cache_write_input_tokens};
    $S->{ev}{$key} = [ $t, 'codex', $sid, $f->{cwd} // '', 'openai', $f->{model} // '',
        $in > 0 ? $in : 0, @n{qw(output_tokens cached_input_tokens cache_write_input_tokens)}, 0, undef ];
}
sub scan_opencode {
    my $db = "$OCDATA/opencode.db";
    my @st = stat $db or return;
    my $sig = "$st[7]:$st[9]";
    return if ($S->{oc_sig} // '') eq $sig;
    my $since = (($S->{oc_last} // 0) > $KEEP ? $S->{oc_last} - 3600 : $KEEP) * 1000;
    (my $uri = $db) =~ s/([^A-Za-z0-9\/._-])/sprintf '%%%02X', ord $1/ge;
    # immutable=1: no locks and no -shm/-wal files, so a live OpenCode is never touched.
    my $sql = <<"SQL";
SELECT m.id, m.session_id, m.time_created,
 replace(replace(COALESCE(NULLIF(p.name,''), s.directory, ''),char(9),' '),char(10),' '),
 COALESCE(json_extract(m.data,'\$.providerID'),''), COALESCE(json_extract(m.data,'\$.modelID'),''),
 COALESCE(json_extract(m.data,'\$.tokens.input'),0), COALESCE(json_extract(m.data,'\$.tokens.output'),0)
  + COALESCE(json_extract(m.data,'\$.tokens.reasoning'),0),
 COALESCE(json_extract(m.data,'\$.tokens.cache.read'),0), COALESCE(json_extract(m.data,'\$.tokens.cache.write'),0),
 COALESCE(json_extract(m.data,'\$.cost'),0)
FROM message m LEFT JOIN session s ON m.session_id=s.id LEFT JOIN project p ON s.project_id=p.id
WHERE m.time_created >= $since AND json_valid(m.data) AND json_extract(m.data,'\$.role')='assistant';
SQL
    my $pid = open my $fh, '-|';
    return unless defined $pid;
    if (!$pid) {
        open STDERR, '>', '/dev/null';
        no warnings 'exec';
        exec $TOOL{sqlite3}, '-init', '/dev/null', '-batch', '-list', '-noheader', '-separator', "\t", "file:$uri?mode=ro&immutable=1", $sql;
        POSIX::_exit(127);
    }
    my @rows = <$fh>;
    unless (close $fh) { warn "OpenCode database could not be read\n"; return }
    $DIRTY ||= 1;
    for (@rows) {
        chomp; utf8::decode($_); my @r = split /\t/, $_, -1;
        unless (@r == 11) { warn "OpenCode database gave an unexpected answer\n"; return }
        my $t = int((num($r[2]) // 0) / 1000); next if $t <= 0;
        next unless $r[6] || $r[7] || $r[8];
        $S->{ev}{"o:$r[0]"} = [ $t, 'opencode', $r[1], base($r[3]), $r[4], $r[5],
            count($r[6]), count($r[7]), count($r[8]), count($r[9]), 0, (num($r[10]) // 0) > 0 ? num($r[10]) : undef ];
        $S->{oc_last} = $t if $t > ($S->{oc_last} // 0);
    }
    $S->{oc_sig} = $sig;
}

sub scan_usage {
    for ([ "$CLAUDE/projects", 'claude', \&parse_claude ], [ "$CODEX/sessions", 'codex', \&parse_codex ]) {
        my ($dir, $agent, $fn) = @$_;
        next unless -d $dir;
        find({ no_chdir => 1, wanted => sub { tail_file($_, $agent, $fn) if /\.jsonl$/ && -f $_ && !-l $_ } }, $dir);
    }
    scan_opencode();
    for (grep { $S->{ev}{$_}[0] < $KEEP } keys %{ $S->{ev} }) { delete $S->{ev}{$_}; $DIRTY ||= 1 }
    for (grep { !$S->{files}{$_}{seen} && !-e $_ } keys %{ $S->{files} }) { delete $S->{files}{$_}; $DIRTY ||= 1 }
}

# ---------- 2. prices ($ per token) ----------
# lib/pricing.json is the list agwatch-cli ships, and the matching follows its
# model-pricing.ts, so both tools show the same costs.
my $PRICES;
sub load_prices {
    return $PRICES ||= do { my $d = slurp_json("$LIB/pricing.json") || {}; ref $d->{pricing} eq 'HASH' ? $d->{pricing} : {} };
}
sub price_of {    # like price_for, remembered between runs until the list changes
    my $m = shift;
    my @st = stat "$LIB/pricing.json"; my $sig = @st ? "$st[7]:$st[9]" : '';
    @$S{qw(prices prices_at)} = ({}, $sig) if ($S->{prices_at} // '') ne $sig;
    $S->{prices}{$m} = price_for($m, load_prices()) unless exists $S->{prices}{$m};
    return $S->{prices}{$m};
}
sub model_key {
    my $k = lc shift;
    $k =~ s{.*/}{}; $k =~ s/\[[^\]]*\]$//;
    $k =~ s/^(?:[a-z-]+\.)+(?=[a-z])//;    # bedrock: us.anthropic.claude-...
    $k =~ s/\@/-/;
    if ($k =~ /^claude/) { $k =~ s/-v\d+(?::\d+)?$//; 1 while $k =~ s/(\d)\.(\d)/$1-$2/ }
    return $k;
}
sub undated { my $k = shift; $k =~ s/-(?:20\d{6}|20\d\d-\d\d-\d\d)$//; $k =~ s/-latest$//; $k }
sub family {
    my $k = shift;
    return if $k !~ /^(?:claude|gpt|glm|gemini|grok|kimi|minimax|deepseek)/ || $k =~ /\d+b\b/;
    my @v = $k =~ /(\d+)/g or return;
    $k =~ s/\d+//g; $k =~ s/[^a-z]+/-/g; $k =~ s/-$//;
    return ($k, \@v);
}
sub vercmp {
    my ($x, $y) = @_;
    for my $i (0 .. (@$x > @$y ? $#$x : $#$y)) { my $d = ($x->[$i] // 0) <=> ($y->[$i] // 0); return $d if $d }
    return 0;
}
my %price_memo;
sub price_for {    # undef when no list knows the model
    my ($m, $P) = @_;
    return $price_memo{$m} if exists $price_memo{$m};
    return $price_memo{$m} = do {
        my $k = model_key($m);
        my $hit = $P->{$k};
        $hit ||= { input => 0, output => 0, cachedInput => 0, cachedWrite => 0 } if $k =~ /[-:]free$/;
        $hit ||= $P->{ $k = undated($k) };
        if (!$hit && $k =~ /^(.+)-fast$/) { $hit = price_for($1, $P); $hit = $hit->{priority} if $hit && $hit->{priority} }
        my $v = $k;
        while (!$hit && $v =~ s/-(?:thinking|preview|exp|experimental|minimal|low|medium|high|xhigh|max)$//) { $hit = $P->{$v} }
        if (!$hit && (my ($fam, $want) = family($k))) {    # newer than the list: closest version of the same line
            my @m = sort { vercmp($a->[0], $b->[0]) } map { my ($f, $n) = family(undated($_)); $f && $f eq $fam ? [ $n, $_ ] : () } keys %$P;
            my ($older) = grep { vercmp($_->[0], $want) <= 0 } reverse @m;
            $hit = $P->{ ($older || $m[0])->[1] } if @m;
        }
        $hit;
    };
}
sub cost_of {
    my ($e, $prices) = @_;
    return $e->[11] if defined $e->[11];
    my $p = $prices->{ $e->[5] } or return 0;
    $p = $p->{above} if $p->{above} && $e->[6] + $e->[8] + $e->[9] > $p->{above}{tokens};
    my $h = $e->[10] > $e->[9] ? $e->[9] : $e->[10];
    return $e->[6] * $p->{input} + $e->[7] * $p->{output} + $e->[8] * $p->{cachedInput}
        + ($e->[9] - $h) * $p->{cachedWrite} + $h * ($p->{cachedWrite1h} // $p->{cachedWrite});
}
my %AGENT = (claude => 'Claude Code', codex => 'Codex', opencode => 'OpenCode');
# All periods in one pass: with a long history this is the main cost of a refresh.
sub analytics {
    my ($prices, %since) = @_;
    my @names = sort { $since{$a} <=> $since{$b} } keys %since;    # longest period first
    my %out = map { $_ => { sum => { map { $_ => 0 } qw(cost inputTokens outputTokens cachedTokens calls) }, all => {}, g => {} } } @names;
    for my $e (values %{ $S->{ev} }) {
        next if $e->[0] < $since{ $names[0] };
        my $c = cost_of($e, $prices);
        my $s = "$e->[1]\t$e->[2]";
        for my $n (@names) {
            last if $e->[0] < $since{$n};
            my $o = $out{$n}; my $sum = $o->{sum};
            $o->{all}{$s} = 1;
            $sum->{cost} += $c; $sum->{calls}++;
            $sum->{inputTokens} += $e->[6]; $sum->{outputTokens} += $e->[7]; $sum->{cachedTokens} += $e->[8];
            for ([ agent => $AGENT{ $e->[1] } // $e->[1] ], [ model => $e->[5] || 'Unknown model' ], [ project => $e->[3] || 'Unknown project' ]) {
                my $r = $o->{g}{ $_->[0] }{ $_->[1] } ||= { name => $_->[1], id => $e->[1], cost => 0, inputTokens => 0, outputTokens => 0, calls => 0, s => {} };
                $r->{cost} += $c; $r->{inputTokens} += $e->[6]; $r->{outputTokens} += $e->[7]; $r->{calls}++; $r->{s}{$s} = 1;
            }
        }
    }
    my %result;
    for my $n (@names) {
        my ($sum, $all, $g) = @{ $out{$n} }{qw(sum all g)};
        $sum->{sessions} = keys %$all;
        my %o = (usage => $sum);
        for my $k (qw(agent model project)) {
            my @r = sort { $b->{cost} <=> $a->{cost} || $a->{name} cmp $b->{name} } values %{ $g->{$k} || {} };
            $#r = 19 if @r > 20;
            $_->{sessions} = keys %{ delete $_->{s} } for @r;
            $o{$k} = \@r;
        }
        my $tot = 0; $tot += $_->{inputTokens} + $_->{outputTokens} for @{ $o{agent} };
        $o{mix} = [ map { { id => $_->{id}, name => $_->{name}, percent => $tot ? ($_->{inputTokens} + $_->{outputTokens}) / $tot * 100 : 0 } } @{ $o{agent} } ];
        $result{$n} = \%o;
    }
    return \%result;
}

# ---------- 3. provider limits ----------
sub parse_anthropic {
    my ($d) = @_; my @w;
    for my $l (@{ ref $d->{limits} eq 'ARRAY' ? $d->{limits} : [] }) {
        next unless ref $l eq 'HASH';
        my $kind = $l->{kind} // $l->{group} // '';
        my $m = ref $l->{scope} eq 'HASH' ? $l->{scope}{model} : undef;
        my $name = ref $m eq 'HASH' ? $m->{display_name} // $m->{id} : $m;
        $name = undef if ref $name; $kind = '' if ref $kind;
        my $label = $name ? "Weekly - $name" : $kind =~ /session|five/ ? '5 hour usage limit'
            : $kind =~ /week|seven/ ? ($kind =~ /scoped/ ? 'Weekly - scoped' : 'Weekly usage limit') : title($kind || 'Usage limit');
        push @w, win($label, $l->{percent} // $l->{utilization}, $l->{resets_at});
    }
    return @w if @w;
    for my $k (sort keys %$d) {
        next unless $k =~ /^(five_hour|seven_day)(?:_(\w+))?$/ && ref $d->{$k} eq 'HASH';
        my $label = $1 eq 'five_hour' ? '5 hour usage limit' : $2 ? 'Weekly - ' . title($2) : 'Weekly usage limit';
        push @w, win($label, $d->{$k}{utilization}, $d->{$k}{resets_at});
    }
    return @w;
}
sub parse_openai {
    my ($d) = @_; my $r = $d->{rate_limit}; return unless ref $r eq 'HASH';
    return map { my $w = $r->{"${_}_window"};
        ref $w eq 'HASH' ? win(span_label($w->{limit_window_seconds}), $w->{used_percent},
            $w->{reset_at} // (num($w->{reset_after_seconds}) ? $NOW + $w->{reset_after_seconds} : undef)) : () } qw(primary secondary);
}
sub parse_zai {
    my ($d) = @_; my $ls = ref $d->{data} eq 'HASH' ? $d->{data}{limits} : undef; my @w;
    for my $l (@{ ref $ls eq 'ARRAY' ? $ls : [] }) {
        next unless ref $l eq 'HASH';
        my ($t, $u, $n) = (ref $l->{type} ? '' : $l->{type} // '', num($l->{unit}) // 0, num($l->{number}) // 1);
        my $label = $t eq 'TIME_LIMIT' ? 'Monthly web tools' : $u == 3 ? span_label($n * 3600)
            : $u == 6 ? span_label($n * 604800) : $u == 5 ? 'Monthly usage limit' : title(lc $t);
        push @w, win($label, $l->{percentage}, $l->{nextResetTime});
    }
    return @w;
}
sub parse_ocgo {
    my ($d) = @_; my $u = ref $d->{usage} eq 'HASH' ? $d->{usage} : return;
    my %l = (rolling => '5 hour usage limit', weekly => 'Weekly usage limit', monthly => 'Monthly usage limit');
    return map { ref $u->{$_} eq 'HASH' ? win($l{$_}, $u->{$_}{percent}, $u->{$_}{resetsAt}) : () } qw(rolling weekly monthly);
}

# Claude Code names the Keychain item after its config folder: the plain name for
# the default folder, plus a hash for any other. Another folder is another
# account, so a custom agents' home never falls back to the plain name.
my $KEYCHAIN_REFUSED = 0;
sub claude_keychain {
    return if ($C{KEYCHAIN} // '') =~ /^(?:off|no|0)$/i || !-x $TOOL{security};    # macOS only
    return if !-d $CLAUDE;    # no Claude Code here, no question
    if (($S->{keychain_retry} // 0) > $NOW) { $KEYCHAIN_REFUSED = 1; return }
    my $hashed = 'Claude Code-credentials-' . substr(sha256_hex($CLAUDE), 0, 8);
    for my $item ($CLAUDE eq "$ENV{HOME}/.claude" ? 'Claude Code-credentials' : (), $hashed) {
        my $pid = open my $fh, '-|';
        return unless defined $pid;
        if (!$pid) {
            open STDERR, '>', '/dev/null';
            no warnings 'exec';
            exec $TOOL{security}, 'find-generic-password', '-s', $item, '-w';
            POSIX::_exit(127);
        }
        # macOS may ask the user for permission here: wait a minute, not forever.
        my $t = eval { local $SIG{ALRM} = sub { die "timeout\n" }; alarm 60; local $/; my $r = <$fh>; alarm 0; $r };
        alarm $MAX_RUN;    # the overall limit again
        kill 'TERM', $pid unless defined $t || !$@;
        close $fh; my $code = $? >> 8;
        my $d = defined $t && $code == 0 ? eval { decode_json($t) } : undef;
        return $d->{claudeAiOauth} if ref hash($d)->{claudeAiOauth} eq 'HASH' && !ref $d->{claudeAiOauth}{accessToken};
        next if $code == 44;                        # no such item
        $S->{keychain_retry} = $NOW + 3600; $KEYCHAIN_REFUSED = 1; return; # refused or locked: do not ask again every few minutes
    }
    return;
}
sub credentials {
    my @p;
    # Hidden providers first: their logins are not even read.
    my %off = map { $_ => 1 } split /[\s,]+/, $C{HIDE_PROVIDERS} // '';
    my $oc = $off{openai} && $off{zai} && $off{'opencode-go'} ? {} : slurp_json("$OCDATA/auth.json") || {};
    my $cl = $off{anthropic} ? undef : hash(slurp_json("$CLAUDE/.credentials.json"))->{claudeAiOauth};
    $cl = undef if ref $cl ne 'HASH' || ref $cl->{accessToken};
    # On a Mac, Claude Code normally keeps its login in the Keychain instead.
    if (!$off{anthropic} && (!$cl || !$cl->{accessToken} || (epoch($cl->{expiresAt}) // $NOW + 1) <= $NOW)) {
        my $k = claude_keychain();
        $cl = $k if $k && $k->{accessToken} && (!$cl || (epoch($k->{expiresAt}) // 0) > (epoch($cl->{expiresAt}) // 0));
    }
    my %a = (id => 'anthropic', name => 'Anthropic', app => 'Claude Code', parse => \&parse_anthropic);
    push @p, { %a, key => $cl->{accessToken}, exp => epoch($cl->{expiresAt}),
        head => ['anthropic-beta: oauth-2025-04-20'],
        ua => $C{CLAUDE_USER_AGENT} } if $cl && $cl->{accessToken};
    push @p, { %a, status => !-d $CLAUDE ? 'not_installed' : $KEYCHAIN_REFUSED ? 'keychain' : 'signed_out' } unless @p;

    my $cxfile = $off{openai} ? {} : hash(slurp_json("$CODEX/auth.json"));
    my $cx = $cxfile->{tokens};
    $cx = undef if ref $cx ne 'HASH' || ref $cx->{access_token} || ref $cx->{account_id};
    my $from = 'Codex';
    my ($tok, $acc, $exp) = $cx ? @$cx{qw(access_token account_id)} : ();
    if ($tok && $tok =~ /^[^.]+\.([^.]+)\./) {    # JWT: read the expiry only
        (my $b = $1) =~ tr{-_}{+/};
        require MIME::Base64;
        my $c = eval { decode_json(MIME::Base64::decode_base64($b)) };
        $exp = num(hash($c)->{exp});
    }
    my $o = $off{openai} ? undef : $oc->{openai};
    $o = undef if ref $o ne 'HASH' || ref $o->{access} || ref $o->{accountId};
    if ($o && $o->{access} && (!$tok || ($exp && $exp <= $NOW && ($o->{accountId} // '') eq ($acc // '')))) {
        ($tok, $acc, $exp) = ($o->{access}, $o->{accountId}, epoch($o->{expires})); $from = 'OpenCode';
    }
    my %o = (id => 'openai', name => 'OpenAI', app => $from, parse => \&parse_openai);
    push @p, $tok ? { %o, key => $tok, exp => $exp, head => [ $acc ? "chatgpt-account-id: $acc" : () ] }
        : { %o, status => $cxfile->{OPENAI_API_KEY} ? 'api_key' : -d $CODEX ? 'signed_out' : 'not_installed' };

    my %z = (id => 'zai', name => 'Z.AI', app => 'OpenCode', parse => \&parse_zai);
    my $none = -d $OCDATA ? 'not_set_up' : 'not_installed';
    my ($zk) = grep { my $k = hash($oc->{ $_->[0] })->{key}; $k && !ref $k } [ 'zai-coding-plan', 'zai' ], [ 'zhipuai-coding-plan', 'zhipu' ];
    push @p, $zk ? { %z, url => $URL{ $zk->[1] }, key => $oc->{ $zk->[0] }{key}, head => [] } : { %z, status => $none };
    my $gk = hash($oc->{'opencode-go'})->{key};
    push @p, { id => 'opencode-go', name => 'OpenCode Go', app => 'OpenCode', parse => \&parse_ocgo, $gk && !ref $gk ? (key => $gk, head => []) : (status => $none) };
    return grep { !$off{ $_->{id} } } @p;
}
sub start_request {
    my ($p) = @_;
    # A value that could break out of the quoted curl config is refused.
    for ($p->{key}, @{ $p->{head} }, $p->{ua} // $UA) { return if /["\\]|[^\x20-\x7e]/ }
    my $cfg = join "\n", 'silent', 'max-time = 20', 'max-filesize = 1000000', 'proto = "=https"', 'write-out = "\n%{http_code}"',
        'url = "' . ($p->{url} || $URL{ $p->{id} }) . '"', 'user-agent = "' . ($p->{ua} // $UA) . '"',
        'header = "Accept: application/json"', qq(header = "Authorization: Bearer $p->{key}"),
        (map { qq(header = "$_") } @{ $p->{head} }), '';
    my $pid = open my $out, '-|';
    return unless defined $pid;
    if (!$pid) {    # token goes through stdin so it never shows up in `ps`
        open my $in, '|-', $TOOL{curl}, '-q', '-K', '-' or POSIX::_exit(1);
        print {$in} $cfg; close $in; POSIX::_exit(0);
    }
    return $out;
}
# What can be the matter with a provider. Tone "quiet" is a fact, not a fault: it
# is simply not in use here. "warn" needs a look or goes away by itself.
sub describe {
    my ($p, $st, $code) = @_;
    my ($n, $app) = @$p{qw(name app)};
    my $signin = $p->{id} =~ /^(?:zai|opencode-go)$/ ? "Check its key in $app." : "Sign in again with $app.";
    my %t = (
        ready         => [ ok    => '', '' ],
        not_installed => [ quiet => 'Not installed', "$app was not found in your agents' home." ],
        signed_out    => [ quiet => 'Not signed in', "$app is installed, but not signed in. Sign in there to see its limits." ],
        not_set_up    => [ quiet => 'Not set up', "There is no $n key in $app. Add one there to see its limits." ],
        api_key       => [ quiet => 'No plan', "$app uses an API key here. Limits belong to a plan." ],
        no_plan       => [ quiet => 'No plan', "This account has no $n plan with limits." ],
        expired       => [ warn  => 'Sign-in expired', "Use $app once to renew it." ],
        rejected      => [ warn  => 'Sign-in rejected', "$n did not accept the saved sign-in. $signin" ],
        no_access     => [ warn  => 'No access', "$n does not let this sign-in read limits. $signin" ],
        keychain      => [ warn  => 'No access', "macOS refused access to the $app sign-in in your Keychain. The question comes back within an hour." ],
        busy          => [ warn  => 'Paused', "$n got too many requests. The next check is in a few minutes." ],
        offline       => [ warn  => 'Offline', "$n could not be reached. The next refresh tries again." ],
        unavailable   => [ warn  => 'Unavailable', "$n has a problem right now" . ($code ? " (HTTP $code)" : '') . '. The next refresh tries again.' ],
        unknown       => [ warn  => 'Not readable', "$n answered in a way this version does not know" . ($code && $code != 200 ? " (HTTP $code)" : '') . '. An update of agwatch-macos may help.' ],
        waiting       => [ warn  => 'Waiting', "$n is asked at the next refresh." ],
    );
    return @{ $t{$st} || $t{unknown} };
}
# Works out the state from a reply without usable limits.
sub diagnose {
    my ($p, $code, $d) = @_;
    $d = hash($d);
    my $err = hash($d->{error}); my $text = lc join ' ', grep { defined && !ref } $err->{type}, $err->{message}, $d->{msg}, $d->{message}, ref $d->{error} ? () : $d->{error};
    my $inner = num($d->{code}) // 0;    # Z.AI answers HTTP 200 and puts the error inside
    return 'offline'   if !$code;
    return 'busy'      if $code == 429;
    return 'no_plan'   if $code == 402 || $text =~ /subscription required|entitlement|coding plan|no active (?:plan|subscription)/;
    return 'rejected'  if $code == 401 || $inner == 401 || ($inner >= 1000 && $inner <= 1004);
    return 'no_access' if $code == 403;
    return 'unavailable' if $code >= 500 || $inner >= 500;
    return 'no_plan'   if $code == 200 && (exists $d->{five_hour} || exists $d->{rate_limit} || ref $d->{limits} eq 'ARRAY');    # known reply, but empty
    return 'unknown';
}
sub fetch_limits {
    my @p = credentials();
    for my $p (@p) {
        my $c = $S->{prov}{ $p->{id} } ||= {};
        if ($p->{status}) { %$c = (); next }    # nothing to ask, and old numbers are not this state's
        # A new sign-in is tried at once. Only a few digits of a hash are kept to notice it.
        my $mark = substr sha256_hex($p->{key}), 0, 8;
        if (($c->{status} // '') =~ /^(?:rejected|no_plan|no_access|expired)$/ && ($c->{mark} // '') ne $mark) { delete @$c{qw(tried retry status code)} }
        $c->{mark} = $mark;
        if ($p->{exp} && $p->{exp} <= $NOW) { @$c{qw(status code)} = ('expired', undef); next }
        delete $c->{status} if ($c->{status} // '') eq 'expired';
        # Hard floor per provider, however often this script is started.
        next if ($c->{retry} // 0) > $NOW || ($c->{tried} // 0) > $NOW - $FLOOR || $KEEP_LIMITS;
        $c->{tried} = $NOW;
        $p->{ask} = 1;
    }
    save_limits();    # before asking, so a killed run still counts as an attempt
    for my $p (grep { $_->{ask} } @p) { $p->{fh} = start_request($p) or $S->{prov}{ $p->{id} }{status} = 'rejected' }
    my @out;
    for my $p (@p) {
        my $c = $S->{prov}{ $p->{id} };
        if (my $fh = $p->{fh}) {
            my $r = ''; read $fh, $r, 1_000_100; close $fh;    # no reply is near 1 MB
            my $code = $r =~ s/\n(\d{3})\s*\z// ? $1 + 0 : 0;
            my $d = eval { decode_json($r) };
            my @w = $code == 200 && ref $d eq 'HASH' ? eval { $p->{parse}->($d) } : ();
            $#w = 19 if @w > 20;
            if (@w) { %$c = (limits => \@w, at => $NOW, tried => $NOW, mark => $c->{mark}) }
            else {
                @$c{qw(status code)} = (diagnose($p, $code, $d), $code);
                $c->{retry} = $NOW + 900 if $c->{status} eq 'busy';
                delete @$c{qw(limits at)} if $c->{status} eq 'no_plan';
            }
        }
        my $st = $p->{status} // $c->{status} // ($c->{limits} ? 'ready' : 'waiting');
        my ($lim, $at) = ($c->{limits}, $c->{at});
        my ($tone, $short, $text) = describe($p, $st, $c->{code});
        # Codex writes its limits into every session log: use that when it is newer.
        if ($p->{id} eq 'openai' && $tone eq 'warn' && $S->{codex_rl} && $S->{codex_rl_at} > ($at // 0)) {
            my $r = $S->{codex_rl};
            $lim = [ map { my $w = $r->{$_}; ref $w eq 'HASH' && ($w->{resets_at} // 0) > $NOW ? win(span_label(($w->{window_minutes} // 0) * 60), $w->{used_percent}, $w->{resets_at}) : () } qw(primary secondary) ];
            $at = $S->{codex_rl_at}; $text .= ' Until then: the numbers of the last Codex session.';
        }
        # After a reset nobody has asked about, the real number is unknown, not 0%.
        my @l = grep { $st eq 'ready' || !$_->{resetAt} || $_->{resetAt} > $NOW * 1000 } @{ $lim || [] };
        @l = map { win($_->{label}, $_->{usedPercent}, $_->{resetAt}) } @l;
        push @out, { id => $p->{id}, name => $p->{name}, limits => \@l, observedAt => $at && @l ? $at * 1000 : undef,
            state => $st, tone => $tone, short => $short, message => $text || undef };
    }
    return [ (grep { $_->{tone} ne 'quiet' } @out), (grep { $_->{tone} eq 'quiet' } @out) ];
}

# ---------- 4. menu bar icon ----------
# An 18 pt gauge at 3x, black with alpha: macOS recolours it for light and dark
# menu bars. The filled part and the needle show the fullest limit.
sub icon_png {
    my ($pct) = @_;
    my ($N, $SS, $PI) = (54, 4, 4 * atan2(1, 1));
    my ($cx, $cy, $R, $half) = (9, 9.9, 7.1, 1.05);    # points
    my $at = sub { my $a = (225 - 270 * $_[0]) * $PI / 180; ($cx + $_[1] * cos $a, $cy - $_[1] * sin $a) };
    my $lvl = $pct / 100;
    my @cap = ([ $at->(0, $R) ], [ $at->(1, $R) ], [ $at->($lvl, $R) ]);
    my ($nx, $ny) = $at->($lvl, 4.3);
    my $near = sub { my ($x, $y, $p, $r) = @_; ($x - $p->[0])**2 + ($y - $p->[1])**2 <= $r * $r };
    my $raw = '';
    for my $py (0 .. $N - 1) {
        $raw .= "\0";
        for my $px (0 .. $N - 1) {
            my $sum = 0;
            for my $i (0 .. $SS * $SS - 1) {
                my $x = ($px + ($i % $SS + .5) / $SS) * 18 / $N;
                my $y = ($py + (int($i / $SS) + .5) / $SS) * 18 / $N;
                my ($dx, $dy) = ($x - $cx, $y - $cy);
                my $t = (225 - atan2(-$dy, $dx) * 180 / $PI); $t -= 360 if $t >= 360; $t += 360 if $t < 0;
                $t /= 270;                                  # 0..1 along the arc, more than 1 in the gap
                my $on = abs(sqrt($dx * $dx + $dy * $dy) - $R) <= $half;
                # needle: distance to the segment from the centre to ($nx, $ny)
                my ($vx, $vy) = ($nx - $cx, $ny - $cy);
                my $k = ($dx * $vx + $dy * $vy) / ($vx * $vx + $vy * $vy); $k = $k < 0 ? 0 : $k > 1 ? 1 : $k;
                my $needle = ($dx - $k * $vx)**2 + ($dy - $k * $vy)**2 <= .85**2 || $dx * $dx + $dy * $dy <= 1.55**2;
                my $full = $needle || ($lvl > 0 && (($on && $t <= $lvl) || $near->($x, $y, $cap[0], $half) || $near->($x, $y, $cap[2], $half)));
                $sum += $full ? 1 : (($on && $t <= 1) || $near->($x, $y, $cap[0], $half) || $near->($x, $y, $cap[1], $half)) ? .36 : 0;
            }
            $raw .= pack 'CC', 0, int($sum / ($SS * $SS) * 255 + .5);    # grey + alpha
        }
    }
    my $chunk = sub { my $d = $_[0] . $_[1]; pack('N', length $_[1]) . $d . pack('N', Compress::Zlib::crc32($d)) };
    return "\x89PNG\r\n\x1a\n" . $chunk->('IHDR', pack 'NNCCCCC', $N, $N, 8, 4, 0, 0, 0)
        . $chunk->('IDAT', Compress::Zlib::compress($raw)) . $chunk->('IEND', '');
}

# ---------- 5. render ----------
unlink "$STATE/usage.db";    # cache of 1.0.0, a format that can carry code: never read
$S = load_state();
scan_usage();
save_usage();
my $prov = fetch_limits();
my %seen = map { $_->[5] => 1 } values %{ $S->{ev} };
my $P = { map { $_ => price_of($_) } keys %seen };
my @lt   = localtime $NOW;
my $day0 = mktime(0, 0, 0, @lt[3, 4, 5], 0, 0, -1);
my $int  = 300;
if (open my $fh, '<', "$STATE/interval") { my $v = <$fh> // ''; $int = $1 + 0 if $v =~ /^(0|300|900|1800|3600)\s*$/ }    # 0: only by hand
my $bar = 'text';    # percentages next to the icon, or 'icon' only
if (open my $fh, '<', "$STATE/menubar") { my $v = <$fh> // ''; $bar = $1 if $v =~ /^(text|icon)\s*$/ }
my $theme = 'auto';
if (open my $fh, '<', "$STATE/theme") { my $v = <$fh> // ''; $theme = $1 if $v =~ /^(auto|dark|light)\s*$/ }
my ($checked) = sort { $b <=> $a } map { $S->{prov}{ $_->{id} }{tried} // 0 } @$prov;
$checked ||= $NOW;
# Count from the last provider check: a refresh that only updated local usage
# does not push the next check back.
my $next = $int ? $checked + $int : 0; $next = $NOW + $int if $int && $next <= $NOW;
my %data = (
    providers => $prov, updatedAt => $NOW * 1000, checkedAt => $checked * 1000, nextAt => $next * 1000, floor => $FLOOR * 1000, interval => $int, theme => $theme, menubar => $bar, version => $VER, home => $HOME_DIR,
    ranges => analytics($P, today => $day0, '7d' => $NOW - 7 * 86400, '30d' => $NOW - 30 * 86400),
);
save_limits();

my %mark = (openai => 'OA', anthropic => 'AN', zai => 'Z', 'opencode-go' => 'OC');
my (@t, @tip); my $top = 0;
for my $p (grep { $_->{tone} ne 'quiet' } @$prov) {
    # The menu bar always shows the 5-hour window. "!" warns that some limit of
    # this provider, of any length, is at 90% or more.
    my ($five) = grep { $_->{label} eq '5 hour usage limit' } @{ $p->{limits} };
    my $full = grep { $_->{usedPercent} >= 90 } @{ $p->{limits} };
    if ($five) { $top = $five->{usedPercent} if $five->{usedPercent} > $top }
    push @t, $mark{ $p->{id} } . ' ' . ($five ? sprintf('%.0f%%', $five->{usedPercent}) : "\x{2013}") . ($full ? '!' : '');
    push @tip, "$p->{name}: " . (join(', ', map { (my $l = $_->{label}) =~ s/ usage limit$//; sprintf '%s %.0f%%', $l, $_->{usedPercent} } @{ $p->{limits} }) || $p->{short});
}
my $title = join '  ', @t;
my $json = $J->encode(\%data);
spew("$STATE/data.json", $json);
(my $safe = $json) =~ s/([<>&])/sprintf '\\u%04x', ord $1/ge;    # cannot close the <script> tag
open my $th, '<:raw', "$LIB/panel.html" or die "panel.html missing\n";
my $html = do { local $/; <$th> };
my $i = index $html, '"__DATA__"'; die "bad template\n" if $i < 0;
substr($html, $i, 10) = $safe;
spew("$STATE/panel.html", $html);
spew("$STATE/icon.png", icon_png($top));
spew("$STATE/title.txt", do { my $x = join "\n", $NOW, $title, $next, $VER, @tip, ''; utf8::encode($x); $x });
